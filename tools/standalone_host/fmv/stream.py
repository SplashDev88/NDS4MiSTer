#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Disposable ROM reader. Original ROMs and saves are always read-only here."""
import errno
import hashlib
import json
import os
from pathlib import Path
import struct
import sys
from prepare import CHUNK, Source, VirtualRom, assemble, profile_for
from load_progress import LoadProgress


def send(fd, data):
    data = memoryview(data)
    while data:
        n = os.write(fd, data)
        if n <= 0:
            raise BrokenPipeError('ROM stream closed')
        data = data[n:]


def send_original(output_fd, image, size):
    source = image.source
    at = 0
    if hasattr(os, 'sendfile'):
        try:
            os.posix_fadvise(source.fd, 0, size, os.POSIX_FADV_SEQUENTIAL)
        except (AttributeError, OSError):
            pass
        while at < size:
            try:
                count = os.sendfile(output_fd, source.fd, at, min(1024*1024, size-at))
            except OSError as error:
                if error.errno not in (errno.EINVAL, errno.ENOSYS, errno.EOPNOTSUPP):
                    raise
                break
            if not count:
                raise OSError('Short unmodified cartridge transfer')
            at += count
    # Some filesystem and kernel combinations cannot send a file to a pipe.
    for block in image.blocks(at, size):
        send(output_fd, block)


def field_plan(source, env):
    """Only the normal release catalog can select this transfer path."""
    if env.get('NDS_ROM_STREAM_PATCHES') != '1' or env.get('NDS_GUEST_PATCH_IDS') != '@catalog':
        return None
    head = source.read(0, 512)
    game = head[12:15]
    mib = source.size >> 20
    if source.size != mib << 20:
        return None
    plain = game in (b'ADA', b'APA', b'IRE')
    if plain:
        if not ((game == b'IRE' and mib == 512) or
                (game in (b'ADA', b'APA') and mib in (64, 128))):
            return None
        if env.get('NDS_GUEST_PATCH_FALLBACK_FMV') != '1':
            return None
        manifest, ids, digest = None, [], ''
    else:
        if game not in (b'IPG', b'IPK', b'CPU', b'IRA', b'IRB', b'IRD'):
            return None
        from guest_byte_patch import select_environment, center_identity
        try:
            manifest, ids, digest, catalog = select_environment(source, env)
            delivery = manifest.get('delivery')
            if not catalog or not (
                    (game in (b'IPG', b'IPK') and mib == 128 and
                     delivery == 'append-decoded-overlays-v1' and 'johto_models' in manifest) or
                    (game == b'CPU' and mib == 128 and delivery is None) or
                    (game in (b'IRA', b'IRB') and mib == 256 and delivery == 'unova_shapes_v1') or
                    (game == b'IRD' and mib == 512 and center_identity(manifest, ids))):
                return None
        except (ValueError, KeyError, TypeError, IndexError, struct.error, OSError):
            return None

    # Johto appends decoded overlays. Derive the expected size from bounded
    # table reads. Only use it to look up an already verified cache entry.
    size = source.size
    if game in (b'IPG', b'IPK'):
        table, length = struct.unpack_from('<II', head, 0x50)
        if not 512 <= table < table + length <= source.size:
            return None
        for index in sorted({p['overlay'] for p in manifest['patches']}):
            if not 0 <= index < length // 32:
                return None
            ident, _, n = struct.unpack('<III', source.read(table + 32 * index, 12))
            if ident != index or not 0 < n <= CHUNK:
                return None
            size += (n + 511) & ~511
    return manifest, ids, digest, size, hashlib.sha256(head).hexdigest()


def field_blocks(source, stop, mask=None):
    # Keep only one read ahead. Most reads return one complete immutable
    # block, avoiding the extra bytearray copy in the generic range reader.
    try:
        os.posix_fadvise(source.fd, 0, stop, os.POSIX_FADV_SEQUENTIAL)
    except (AttributeError, OSError):
        pass
    erased = b"\xff" * CHUNK
    for at in range(0, stop, CHUNK):
        n = min(CHUNK, stop - at)
        if mask is not None and not mask[at // CHUNK]:
            yield at, erased[:n]
            continue
        block = os.pread(source.fd, n, at)
        if len(block) != n:
            block = source.read(at, n)
        yield at, block


class FieldSource:
    """Keep small model reads and the ARM header out of a second CIFS pass."""

    def __init__(self, source, manifest):
        self.source = source
        self.size = source.size
        self.first = bytearray()
        self.wanted = {}
        self.pieces = {}
        if manifest:
            spec = manifest.get('johto_models') or manifest['patches'][0]
            # The pinned catalog is bounded and carries offsets, never bytes.
            for size, _, spans in spec.get('shapes', ()):
                for header, data in spans:
                    for at, length in ((header, 16), (data, size)):
                        if 0 < length <= 8192 and at % CHUNK + length <= CHUNK:
                            self.wanted.setdefault(at // CHUNK, set()).add((at, length))

    def observe(self, at, block):
        if at < 2 * 1024**2:
            self.first.extend(block)
        for start, size in self.wanted.get(at // CHUNK, ()):
            self.pieces[start, size] = block[start-at:start-at+size]

    def read(self, at, size):
        if at >= 0 and size >= 0 and at + size <= len(self.first):
            return bytes(self.first[at:at+size])
        data = self.pieces.get((at, size))
        return data if data is not None else self.source.read(at, size)

    def unchanged(self):
        self.source.unchanged()

    def sha256(self, progress=lambda n: None):
        return self.source.sha256(progress)


def field_window(records):
    # CIFS can deliver several MiB in a burst and then block on the next
    # request. Let a single reader fetch up to 4 MiB ahead while SHA and
    # host transfers run. Never materialize a cartridge in process memory.
    from collections import deque
    from prepared_cache import cache_cpu_worker
    try:
        from concurrent.futures import ThreadPoolExecutor
        reader = ThreadPoolExecutor(max_workers=1, initializer=cache_cpu_worker)
    except (ImportError, OSError, RuntimeError):
        yield from records
        return
    pending = deque()
    with reader:
        try:
            while True:
                try:
                    while len(pending) < 16:
                        pending.append(reader.submit(next, records, None))
                except (OSError, RuntimeError):
                    for future in pending:
                        block = future.result()
                        if block is not None:
                            yield block
                    yield from records
                    return
                block = pending.popleft().result()
                if block is None:
                    return
                yield block
        finally:
            for future in pending:
                future.cancel()


def field_entry(store, size, count, manifest):
    """Verify the complete small entry before issuing any transfer commands."""
    from prepared_cache import _records, log
    entry = store.entry()
    if not entry:
        return None
    f, meta = entry
    try:
        with f:
            if meta['bytes'] > 1024**2:
                raise ValueError('oversized field cache')
            records = []
            for at, data, _ in _records(f, meta, size, False):
                if len(records) > 4096:
                    raise ValueError('too many field records')
                records.append((at, data))
        at, data = records[0]
        mask = data[32:]
        if at or len(mask) != count or not mask[0] or any(b > 1 for b in mask):
            raise ValueError('invalid field block map')
        if bool(manifest) != (len(records) > 1):
            raise ValueError('unexpected field edits')
        return mask, data[:32], records[1:]
    except (ValueError, OSError, IndexError) as error:
        log('invalid field cache, rebuilding: '+str(error))
        return None


def save_field(store, mask, identity, edits):
    # A synchronous MiSTer SD mount makes a second copy of the game an
    # expensive first load. Only persist the verified layout and edits.
    from prepared_cache import Writer, log
    writer = None
    try:
        store.invalidate()
        writer = Writer(store, 1024**2, buffer_size=512*1024)
        writer.append(0, identity+mask)
        for at, data in edits:
            writer.append(at, data)
        writer.commit()
    except (ValueError, OSError) as error:
        log('field cache write skipped: '+str(error))
    finally:
        if writer:
            writer.abort()


def transfer_field(source, plan, env, emit, work):
    """Upload each fixed-size image while checking it, under host reset."""
    from contextlib import closing
    from guest_byte_patch import assemble as assemble_guest
    from prepared_cache import DEFAULT_ROOT, Store, _read_ahead, cache_key, loader_identity, log
    from stream_load import transfer_limit
    manifest, ids, digest, size, header = plan
    limit = transfer_limit(size)
    to_read = min(source.size, limit)
    count = (to_read + CHUNK - 1) // CHUNK
    store = None
    root = env.get('NDS_ROM_CACHE_DIR', str(DEFAULT_ROOT))
    if root not in ('', 'off') and is_cifs(source):
        try:
            key = cache_key(source, ['field-v2', header, size, digest, ids], loader_identity())
            store = Store(root, key)
        except (OSError, ValueError) as error:
            log('field cache unavailable: '+str(error))
    if not store and (not manifest or size != source.size):
        return False

    def frame(at, n, op):
        emit(struct.pack('<Qii', at, n, op))

    def write(at, data):
        if not 0 < len(data) <= CHUNK or not 0 <= at <= limit-len(data):
            raise ValueError('Field block outside cartridge memory')
        frame(at, len(data), 10)
        emit(data)

    try:
        entry = field_entry(store, size, count, manifest) if store else None
        ff = b'\xff' * CHUNK
        source.unchanged()
        if not entry:
            # Check the entire unmapped tail before choosing the protocol.
            # A non-erased tail needs the original SDRAM-capable reader.
            for at in range(limit, source.size, CHUNK):
                if source.read(at, CHUNK) != ff:
                    return False
                frame(at + CHUNK - limit, 0, 7)
                work.update(0, 600, at + CHUNK - limit, source.size-limit)
            source.unchanged()

        # The host pre-fills with FF and holds the DS in reset until op 8.
        # The first Johto load must authenticate the appended image before
        # announcing its size. Fixed-size games can stream in one pass.
        defer = not entry and size != source.size
        if not defer:
            frame(size, 0, 9)
        view = FieldSource(source, manifest) if manifest and not entry else None
        start = 600 if not entry and source.size > limit else 0
        end = 7600 if defer else 9300
        checksum = hashlib.sha256()
        identity = bytes(32)
        mask = entry[0] if entry else bytearray(count)
        stop = min(to_read, (mask.rfind(b'\x01')+1)*CHUNK) if entry else to_read
        # Raw games have no SHA or model work to overlap.
        ahead = field_window if manifest and store else _read_ahead
        with closing(ahead(field_blocks(source, stop, mask if entry else None))) as blocks:
            for at, block in blocks:
                if view:
                    view.observe(at, block)
                if manifest:
                    checksum.update(block)
                if block != ff:
                    if not entry:
                        mask[at // CHUNK] = 1
                        if manifest:
                            identity = checksum.digest()
                    if not defer:
                        write(at, block)
                done = at + len(block)
                frame(done, 0, 7)
                work.update(start, end, done, stop)
        source.unchanged()
        if entry:
            # Only FF ranges proved on the first load are omitted. Recheck
            # the entire populated prefix before applying cached edits.
            if manifest and checksum.digest() != entry[1]:
                store.invalidate()
                raise ValueError('Cartridge changed since field preparation')
            edits = entry[2]
            log('field hit verified')
        else:
            image = VirtualRom(source, source.size).finish()
            verified = True
            if manifest:
                for _ in range(to_read, source.size, CHUNK):
                    checksum.update(ff)
                source._sha256 = checksum.hexdigest()
                image, report = assemble_guest(view, manifest, ids)
                verified = report['state'] == 'applied_to_virtual_image'
                report.update(catalog_version=1, manifest_sha256=digest,
                              selected_identity={k: manifest[k] for k in ('game_code', 'revision', 'header_sha1')})
                print('GUEST_PATCH_RESULT '+json.dumps(report, sort_keys=True), file=sys.stderr, flush=True)
            if image.size != size:
                if defer:
                    return False
                raise ValueError('Prepared cartridge size differs')
            edits = image.patches
            if store and verified:
                source.unchanged()
                save_field(store, mask, identity, edits)
            if defer:
                frame(size, 0, 9)
                at = 0
                for data in image.blocks(0, limit):
                    write(at, data)
                    at += len(data)
                    work.update(end, 9700, at, limit)
                if at != limit:
                    raise ValueError('Short field cartridge')
        if not defer:
            for at, data in edits:
                write(at, data)
        source.unchanged()
        frame(size, 0, 7)
        frame(0, 0, 11)
        work.update(9700, 9900)
        frame(limit, 0, 8)
        return True
    finally:
        if store:
            store.close()


def lunar_cache_plan(source, environment):
    if (environment.get('NDS_ROM_STREAM_PATCHES') != '1' or
            environment.get('NDS_ROM_CACHE_DIR') in ('', 'off') or
            source.size > 252*1024**2 or source.read(12, 4) not in (b'ALKE', b'ALKP', b'ALKJ')):
        return None
    from guest_byte_patch import select_environment
    try:
        manifest, ids, digest, catalog = select_environment(source, environment)
    except (ValueError, KeyError, TypeError, IndexError, struct.error, OSError):
        return None
    recipes = manifest['patches']
    if (not catalog or manifest.get('delivery') != 'qualified_arm9_blz' or len(recipes) != 1 or
            ids != [recipes[0]['id']] or 'title_model' in recipes[0]):
        return None
    offset, _, _, length = struct.unpack('<4I', source.read(0x20, 16))
    if not (512 <= offset and 0 < length <= CHUNK and offset + length <= source.size):
        return None
    return manifest, ids, digest, offset, length


def prepare_lunar(source, plan, environment, progress):
    from guest_byte_patch import assemble as assemble_guest
    from prepared_cache import DEFAULT_ROOT, Store, Writer, cache_key, loader_identity, log
    manifest, ids, digest, offset, length = plan
    output_sha = manifest['patches'][0]['output_sha256']
    root = environment.get('NDS_ROM_CACHE_DIR', str(DEFAULT_ROOT))
    store = None
    try:
        try:
            store = Store(root, cache_key(source, ['lunar-arm9-v1', digest, output_sha], loader_identity()))
            entry = store.entry()
            if entry:
                file, _ = entry
                with file:
                    header = file.read(12)
                    data = file.read(length)
                    if (header == struct.pack('<QI', offset, length) and len(data) == length
                            and not file.read(1) and hashlib.sha256(data).hexdigest() == output_sha):
                        image = VirtualRom(source, source.size)
                        image.add(offset, data)
                        report = dict(state='applied_to_virtual_image', requested=ids, reason=None,
                                      applied=[dict(id=ids[0], bytes=length)], cache='hit')
                        return image.finish(), report
                store.invalidate()
        except (OSError, ValueError) as error:
            log('Lunar cache unavailable: '+str(error))
        image, report = assemble_guest(source, manifest, ids, progress)
        if store and report['state'] == 'applied_to_virtual_image':
            # Store only the authenticated compressed ARM9 program. All other
            # bytes continue to come from the user's cartridge on every load.
            if len(image.patches) == 1:
                at, data = image.patches[0]
                if at == offset and len(data) == length and hashlib.sha256(data).hexdigest() == output_sha:
                    try:
                        writer = Writer(store, length+12)
                        try:
                            writer.append(offset, data)
                            writer.commit()
                        finally:
                            writer.abort()
                    except (OSError, ValueError) as error:
                        log('Lunar cache write skipped: '+str(error))
        return image, report
    finally:
        if store:
            store.close()


def transfer_lunar(source, plan, environment, emit, work):
    # The DS stays in reset until completion. Transfer and verify the original
    # in one pass, then overlay the qualified ARM9 before releasing reset.
    manifest, ids, catalog_digest, _, _ = plan
    source.unchanged()
    emit(struct.pack('<Qii', source.size, 0, 9))

    def write(at, block):
        emit(struct.pack('<Qii', at, len(block), 10))
        emit(block)

    def progress(done):
        emit(struct.pack('<Qii', done, 0, 7))
        work.update(0, 9000, done, source.size)

    if source.sha256(progress, on_block=write) == manifest['rom_sha256']:
        image, report = prepare_lunar(source, plan, environment, lambda n: None)
        for offset, data in image.patches:
            write(offset, data)
    else:
        report = dict(state='skipped', requested=ids, applied=[], reason='Cartridge identity differs')
    source.unchanged()
    report.update(catalog_version=1, manifest_sha256=catalog_digest,
                  selected_identity={k: manifest[k] for k in ('game_code', 'revision', 'header_sha1')})
    print('GUEST_PATCH_RESULT '+json.dumps(report, sort_keys=True), file=sys.stderr, flush=True)
    emit(struct.pack('<Qii', 0, 0, 11))
    work.update(9700, 9900)
    emit(struct.pack('<Qii', source.size, 0, 8))


# These games use the original cartridge bytes. Keep a verified local
# copy only for network loads, where reading the unmodified body dominates.
# Revision numbers here are inclusive. Patches still have their own guards.
_NETWORK_GAMES = {
    b'YIVE': 0, b'YIVJ': 0, b'YIVP': 0, b'YV5E': 0, b'YV5J': 0, b'YV5P': 0,
    b'YVIE': 0, b'YVIJ': 0, b'YVIP': 0, b'YDQE': 0, b'YDQJ': 0, b'YDQP': 0,
    b'C6CE': 0, b'C6CJ': 0, b'C6CP': 0,
    b'AD2E': 0, b'AD2J': 1, b'AD2K': 0, b'AD2P': 0,
    b'AD3E': 0, b'AD3J': 1, b'AD3K': 0, b'AD3P': 0, b'AD5E': 0,
    b'AD7E': 0, b'AD7P': 0, b'ADGE': 0, b'ADGJ': 1, b'ADGK': 0, b'ADGP': 0,
}


def is_cifs(source):
    device = '%d:%d' % (os.major(source.stat.st_dev), os.minor(source.stat.st_dev))
    try:
        with open('/proc/self/mountinfo', 'rb') as mounts:
            for row in mounts:
                fields = row.split(None, 3)
                if len(fields) == 4 and fields[2] == device.encode() and (
                        b' - cifs ' in fields[3] or b' - smb3 ' in fields[3]):
                    return True
    except OSError:
        pass
    return False


def network_plan(source, image, environment):
    if (environment.get('NDS_ROM_STREAM_PATCHES') != '1' or
            environment.get('NDS_ROM_CACHE_DIR') in ('', 'off') or
            type(image) is not VirtualRom or image.patches or image.source is not source or
            image.size != source.size or source.size not in (32 << 20, 64 << 20, 128 << 20, 256 << 20)):
        return None
    header = source.read(0, 512)
    code = header[12:16]
    if header[30] > _NETWORK_GAMES.get(code, -1) or not is_cifs(source):
        return None
    return ['cifs-original-v1', hashlib.sha256(header).hexdigest()]


def transfer_network(source, image, plan, emit, work, root=None, loader=None):
    """Preserve the normal raw stream on a miss. Replay under reset on a hit."""
    from prepared_cache import DEFAULT_ROOT, Store, Writer, cache_key, loader_identity, log, replay
    from stream_load import transfer_limit
    limit = transfer_limit(source.size)
    required = limit + 12 * ((limit + CHUNK - 1) // CHUNK)
    store = writer = None
    recovery = False
    try:
        try:
            root = root or os.environ.get('NDS_ROM_CACHE_DIR', str(DEFAULT_ROOT))
            store = Store(root, cache_key(source, plan, loader or loader_identity()))
        except OSError as error:
            log('network cache unavailable: '+str(error))
        if store:
            entry = store.entry()
            if entry:
                with entry[0]:
                    source.unchanged()
                    emit(struct.pack('<Qii', source.size, 0, 9))
                    try:
                        replay(source, entry, emit, source.size, work, contiguous=True)
                    except BrokenPipeError:
                        raise
                    except (ValueError, OSError) as error:
                        log('invalid network entry, rebuilding: '+str(error))
                        source.unchanged()
                        recovery = True
                        work.recovery()
                    else:
                        emit(struct.pack('<Qii', source.size, 0, 7))
                        emit(struct.pack('<Qii', 0, 0, 11))
                        work.update(9700, 9900)
                        emit(struct.pack('<Qii', limit, 0, 8))
                        try:
                            os.utime(store.path('.json'), None)
                        except OSError:
                            pass
                        log('network hit verified')
                        return
            try:
                store.invalidate()
                writer = Writer(store, required, buffer_size=4 * (CHUNK + 12))
            except OSError as error:
                log('network cache write disabled: '+str(error))
        # The caller has already checked all omitted FF padding. If a
        # provisional replay failed, overwrite every byte before completion.
        if recovery:
            emit(struct.pack('<Qii', source.size, 0, 7))
            emit(struct.pack('<Qii', 0, 0, 11))
        else:
            emit(struct.pack('<Qii', source.size, 0, 0))
        # MiSTer mounts the card synchronously. Overlap cache writes with
        # CIFS reads. On 256 MiB images, compress on a separate thread.
        # Bound that queue to 8 MiB of original data plus at most 8 MiB of
        # packed data. Join both threads before checking the source again.
        from collections import deque
        from contextlib import ExitStack
        at = 0

        def save_block(offset, data, packed):
            writer.append(offset, data, packed.result())

        with ExitStack() as tasks:
            compressor = None
            worker = None
            pending = deque()
            if writer and writer.file:
                try:
                    from concurrent.futures import ThreadPoolExecutor
                    if source.size == (256 << 20):
                        from prepared_cache import cache_cpu_worker, pack_network_block
                        compressor = tasks.enter_context(ThreadPoolExecutor(
                            max_workers=1, initializer=cache_cpu_worker))
                    worker = tasks.enter_context(ThreadPoolExecutor(max_workers=1))
                except (ImportError, RuntimeError, OSError):
                    writer.abort()
            queue_depth = 32 if compressor else 4
            for block in image.blocks(0, limit):
                if recovery:
                    emit(struct.pack('<Qii', at, len(block), 10))
                emit(block)
                if worker:
                    if len(pending) == queue_depth:
                        pending.popleft().result()
                    try:
                        if compressor:
                            future = compressor.submit(pack_network_block, block)
                            pending.append(worker.submit(save_block, at, block, future))
                        else:
                            pending.append(worker.submit(writer.append, at, block))
                    except (RuntimeError, OSError) as error:
                        log('network cache worker unavailable: '+str(error))
                        worker.shutdown()
                        writer.abort()
                        worker = None
                at += len(block)
                if recovery:
                    work.update(0, 9700, at, limit)
            for task in pending:
                task.result()
        if at != limit:
            raise ValueError('short original cartridge')
        source.unchanged()
        if writer:
            writer.commit()
        source.unchanged()
        emit(struct.pack('<Qii', limit, 0, 8))
    finally:
        if writer:
            writer.abort()
        if store:
            store.close()


def main():
    source_fd, output_fd, parent = map(int, sys.argv[1:])
    # PDEATHSIG survives exec; also close the race before Python initialized.
    if os.getppid() != parent:
        return 1
    source = Source(source_fd)
    work = None
    verification_end = 3000
    def progress(n):
        send(output_fd, struct.pack('<Qii', n, 0, 7))
        if work:
            work.update(0, verification_end, min(n, source.size), source.size)
    image = VirtualRom(source, source.size).finish()
    try:
        # Guest patches reuse this worker and the normal reset-held transfer.
        # A cumulative kit can retain ordinary FMV handling when admission
        # skips a guest patch. Never compose two modified cartridge images.
        guest = any(key in os.environ for key in
                    ('NDS_GUEST_PATCH_MANIFEST', 'NDS_GUEST_PATCH_SHA256', 'NDS_GUEST_PATCH_IDS'))
        if guest:
            from guest_byte_patch import from_environment
            work = LoadProgress(lambda data: send(output_fd, data))
            # Guest byte patches do not convert movies. Their full-ROM check
            # accounts for the preparation half of the bar; avoid the old
            # artificial 30% -> 50% step after that check finishes.
            verification_end = 5000
            plan = field_plan(source, os.environ)
            if plan is not None:
                try:
                    if transfer_field(source, plan, os.environ, lambda data: send(output_fd, data), work):
                        return 0
                except Exception as error:
                    print('GUEST_STREAM_READ_FAILED '+str(error), file=sys.stderr, flush=True)
                    return 1
            plan = lunar_cache_plan(source, os.environ)
            if plan is not None:
                # Once transfer begins, an error must close the worker while
                # reset is held. Never append a different protocol on failure.
                try:
                    transfer_lunar(source, plan, os.environ, lambda data: send(output_fd, data), work)
                except Exception as error:
                    print('GUEST_STREAM_READ_FAILED '+str(error), file=sys.stderr, flush=True)
                    return 1
                return 0
            image, report = from_environment(source, os.environ, progress)
            print('GUEST_PATCH_RESULT '+json.dumps(report, sort_keys=True), file=sys.stderr, flush=True)
            if (report['state'] == 'skipped' and
                    os.environ.get('NDS_GUEST_PATCH_FALLBACK_FMV') == '1'):
                guest = False
                # The host normally selects this existing experiment reader
                # before FMV dispatch. Preserve that selection in a cumulative
                # kit, where explicit guest admission takes precedence.
                from nsmb_runtime import MODES, assemble_for_host
                header = source.read(0, 32)
                mode = os.environ.get('NDS_NSMB_PATCH', 'off')
                if (header[12:16] in (b'A2DE', b'A2DP', b'A2DJ', b'A2DK') and
                        header[30] == 0 and mode in MODES):
                    image = assemble_for_host(source, mode, work)
                    print('NSMB_RUNTIME_APPLIED '+mode+'; original cartridge and save identity retained',
                          file=sys.stderr, flush=True)
                    guest = True
        if not guest:
            registry = json.loads((Path(__file__).parent/'profiles.json').read_text())
            if registry['version'] != 1:
                raise ValueError('unsupported profile version')
        if not guest and os.environ.get('NDS_ROM_STREAM_PATCHES') == '1':
            from stream_load import select_plan
            from prepared_cache import cached_transfer
            plan = select_plan(source, registry['profiles'])
            if plan:
                # After metadata is sent, failures must terminate this stream;
                # never append the incompatible legacy fallback protocol.
                try:
                    cached_transfer(source, plan, lambda data: send(output_fd, data), work=work)
                except Exception as error:
                    print('FMV_STREAM_READ_FAILED '+str(error), file=sys.stderr, flush=True)
                    return 1
                return 0
        if not guest:
            verification_end = 3000
            work = work or LoadProgress(lambda data: send(output_fd, data))
            profile = profile_for(source, registry['profiles'], progress)
            if profile:
                image = assemble(source, profile, progress=progress,
                                 work=lambda n, total: work.update(3000, 5000, n, total))
                print('FMV_AUTO_APPLIED '+profile['key']+' original cartridge; save identity retained',file=sys.stderr,flush=True)
            else:
                print('FMV_AUTO_FALLBACK no qualified cartridge profile',file=sys.stderr,flush=True)
    except (ValueError, KeyError, IndexError, struct.error, OSError) as error:
        # Nothing has been published: an unknown/modified ROM keeps its normal
        # decoder. An I/O error or mid-load mutation still fails the read below.
        image = VirtualRom(source, source.size).finish()
        print('FMV_AUTO_FALLBACK '+str(error),file=sys.stderr,flush=True)
    limit = (464 if image.size > 256*1024*1024 else 252)*1024*1024
    transfer = min(limit,image.size)
    done = limit
    full_cartridge = False
    for block in image.blocks(transfer, image.size):
        if block != b'\xff'*len(block):
            if os.environ.get('NDS_CART_SDRAM') == '1' and image.size > 464*1024*1024:
                full_cartridge = True
                transfer = image.size
                break
            send(output_fd,struct.pack('<Qii',image.size,errno.EINVAL,5))
            return 1
        done += len(block)
        progress(done)
    source.unchanged()
    plan = network_plan(source, image, os.environ)
    if plan is not None:
        transfer_network(source, image, plan, lambda data: send(output_fd, data),
                         work or LoadProgress(lambda data: send(output_fd, data)))
        return 0
    # Keep the progress actually earned above. Unknown/unpatched cartridges
    # can skip preparation entirely; reserving 50% for that absent stage made
    # their bar jump from empty to half full before the first transfer byte.
    send(output_fd,struct.pack('<Qii',image.size,0,14 if full_cartridge else 0))
    if (isinstance(image, VirtualRom) and not image.patches and image.source is source
            and source.read(12, 4) in (b'BRJE', b'BRJJ')):
        send_original(output_fd, image, transfer)
    else:
        for block in image.blocks(0,transfer):
            send(output_fd,block)
    source.unchanged()
    send(output_fd,struct.pack('<Qii',transfer,0,8))
    return 0


if __name__=='__main__':
    try:
        sys.exit(main())
    except BrokenPipeError:
        sys.exit(1)
    except Exception as error:
        print('FMV_AUTO_READ_FAILED '+str(error),file=sys.stderr,flush=True)
        sys.exit(1)
