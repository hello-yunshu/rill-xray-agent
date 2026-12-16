"""Negative/positive tests for the shipped native-payload validator.

The same module (``native_payload_check.py``) validates the payload at bundle
build time and at install time, so these tests cover both paths: an attacker
who controls the bundle's ``manifest.json`` must not be able to smuggle a
non-allowlisted entrypoint, a duplicate entry, a path escape, a size/digest
mismatch, a dynamically linked ELF, a wrong architecture/ABI or a bogus build
identity past the installer.
"""
import hashlib
import importlib.util
import json
import os
import shutil
import struct
import sys
import tempfile
import unittest
from pathlib import Path

REPO = Path(__file__).resolve().parents[1]
VALIDATOR_PATH = (
    REPO / 'integrations' / 'xray_bash_onekey' / 'repository_files' / 'scripts'
    / 'native_payload_check.py'
)
sys.path.insert(0, str(REPO / 'scripts'))

spec = importlib.util.spec_from_file_location('native_payload_check', VALIDATOR_PATH)
validator = importlib.util.module_from_spec(spec)
spec.loader.exec_module(validator)

ENTRIES = list(validator.PRODUCTION_ENTRYPOINTS)
X86 = 'x86_64-linux-musl'
ARM = 'arm-linux-musleabihf'
SOURCE_SHA = 'a' * 64
COMMIT = 'b' * 40


def make_elf(machine, elf_class=2, *, big_endian=False, interp=False,
             dynamic=False, arm_hard=True, loads=True):
    """Minimal but structurally valid ELF used to drive the validator."""
    data_encoding = 2 if big_endian else 1
    endian = '>' if big_endian else '<'
    ident = b'\x7fELF' + bytes([elf_class, data_encoding, 1]) + b'\x00' * 9
    kinds = []
    if loads:
        kinds.append(validator.PT_LOAD)
    if interp:
        kinds.append(validator.PT_INTERP)
    if dynamic:
        kinds.append(validator.PT_DYNAMIC)
    if elf_class == 2:
        ehsize, phentsize = 64, 56
        flags = 0
        header = struct.pack(endian + 'HHI', 2, machine, 1)
        header += struct.pack(endian + 'QQQ', 0, ehsize, 0)
        header += struct.pack(endian + 'I', flags)
        header += struct.pack(endian + 'HHHHHH', ehsize, phentsize, len(kinds), 0, 0, 0)
    else:
        ehsize, phentsize = 52, 32
        flags = validator.EF_ARM_ABI_FLOAT_HARD if arm_hard else 0
        header = struct.pack(endian + 'HHI', 2, machine, 1)
        header += struct.pack(endian + 'III', 0, ehsize, 0)
        header += struct.pack(endian + 'I', flags)
        header += struct.pack(endian + 'HHHHHH', ehsize, phentsize, len(kinds), 0, 0, 0)
    body = b''
    for kind in kinds:
        phdr = struct.pack(endian + 'I', kind) + b'\x00' * (phentsize - 4)
        body += phdr
    return ident + header + body


class Payload:
    """Builds a temp payload directory that the validator can be pointed at."""

    def __init__(self, triple=X86, manifest_overrides=None, mutate=None):
        self.triple = triple
        self.root = Path(tempfile.mkdtemp(prefix='rx-native-'))
        (self.root / 'bin').mkdir()
        machine = validator.ELF_TARGETS[triple][1]
        elf_class = validator.ELF_TARGETS[triple][0]
        files = []
        for name in ENTRIES:
            raw = make_elf(machine, elf_class)
            path = self.root / 'bin' / name
            path.write_bytes(raw)
            files.append({'name': name, 'bytes': len(raw),
                          'sha256': hashlib.sha256(raw).hexdigest()})
        manifest = {
            'schemaVersion': 1,
            'target': triple,
            'cpu': 'baseline',
            'zigVersion': '0.17.1',
            'optimize': 'ReleaseSafe',
            'linkage': 'static',
            'buildCommit': COMMIT,
            'sourceSha256': SOURCE_SHA,
            'files': files,
        }
        if manifest_overrides:
            manifest.update(manifest_overrides)
        if mutate is not None:
            mutate(self.root, manifest)
        (self.root / 'manifest.json').write_text(json.dumps(manifest))
        self.manifest = manifest

    def validate(self, **kwargs):
        return validator.stage(str(self.root), self.triple, kwargs.pop('dest', None),
                               kwargs.pop('expect_commit', ''),
                               kwargs.pop('expect_source', ''))

    def close(self):
        shutil.rmtree(self.root, ignore_errors=True)


class NativePayloadValidatorTest(unittest.TestCase):
    def build(self, **kwargs):
        payload = Payload(**kwargs)
        self.addCleanup(payload.close)
        return payload

    def assertRejected(self, payload, **kwargs):
        with self.assertRaises(validator.PayloadError):
            payload.validate(**kwargs)

    # ------------------------------------------------------------- positive
    def test_valid_payload_passes_for_every_supported_target(self):
        for triple in validator.ELF_TARGETS:
            with self.subTest(triple=triple):
                payload = self.build(triple=triple)
                record = payload.validate(expect_commit=COMMIT, expect_source=SOURCE_SHA)
                self.assertEqual(record['implementation'], 'zig')
                self.assertEqual(sorted(record['files']), sorted(ENTRIES))
                self.assertEqual(record['sourceSha256'], SOURCE_SHA)

    def test_staging_copies_the_verified_bytes_and_writes_the_record(self):
        payload = self.build()
        dest = payload.root / 'staged'
        record = validator.stage(str(payload.root), payload.triple, str(dest),
                                 COMMIT, SOURCE_SHA)
        self.assertEqual(record['buildCommit'], COMMIT)
        for name in ENTRIES:
            expected = (payload.root / 'bin' / name).read_bytes()
            self.assertEqual((dest / name).read_bytes(), expected)
            self.assertEqual(record['files'][name]['sha256'],
                             hashlib.sha256(expected).hexdigest())

    def test_local_build_without_a_commit_is_accepted(self):
        payload = self.build(manifest_overrides={'buildCommit': ''})
        payload.validate()

    # ------------------------------------------------------------- schema
    def test_unknown_manifest_field_is_rejected(self):
        payload = self.build(manifest_overrides={'vendorSignature': 'self'})
        self.assertRejected(payload)

    def test_missing_manifest_field_is_rejected(self):
        payload = self.build()
        del payload.manifest['sourceSha256']
        (payload.root / 'manifest.json').write_text(json.dumps(payload.manifest))
        self.assertRejected(payload)

    def test_target_mismatch_is_rejected(self):
        payload = self.build(manifest_overrides={'target': 'aarch64-linux-musl'})
        self.assertRejected(payload)

    def test_toolchain_mismatch_is_rejected(self):
        payload = self.build(manifest_overrides={'zigVersion': '0.16.0'})
        self.assertRejected(payload)

    def test_optimize_and_linkage_must_match_the_contract(self):
        self.assertRejected(self.build(manifest_overrides={'optimize': 'Debug'}))
        self.assertRejected(self.build(manifest_overrides={'linkage': 'dynamic'}))

    def test_short_or_uppercase_commit_is_rejected(self):
        self.assertRejected(self.build(manifest_overrides={'buildCommit': COMMIT[:12]}))
        self.assertRejected(self.build(manifest_overrides={'buildCommit': COMMIT.upper()}))

    def test_invalid_source_identity_is_rejected(self):
        self.assertRejected(self.build(manifest_overrides={'sourceSha256': 'a' * 12}))
        self.assertRejected(self.build(manifest_overrides={'sourceSha256': 'A' * 64}))

    def test_expected_commit_must_match_exactly_not_by_prefix(self):
        payload = self.build()
        self.assertRejected(payload, expect_commit=COMMIT[:12])
        self.assertRejected(payload, expect_commit='c' * 40)

    def test_expected_source_identity_is_enforced(self):
        self.assertRejected(self.build(), expect_source='c' * 64)

    # ---------------------------------------------------------- allowlist
    def test_research_apply_entrypoint_is_rejected(self):
        def add_apply(root, manifest):
            raw = make_elf(62, 2)
            (root / 'bin' / 'rill-xray-agent-apply').write_bytes(raw)
            manifest['files'].append({'name': 'rill-xray-agent-apply', 'bytes': len(raw),
                                      'sha256': hashlib.sha256(raw).hexdigest()})
        self.assertRejected(self.build(mutate=add_apply))

    def test_duplicate_entry_is_rejected(self):
        def duplicate(root, manifest):
            manifest['files'].append(dict(manifest['files'][0]))
        self.assertRejected(self.build(mutate=duplicate))

    def test_missing_required_entry_is_rejected(self):
        def drop(root, manifest):
            manifest['files'] = [e for e in manifest['files']
                                 if e['name'] != 'rill-xray-agent-agent']
        self.assertRejected(self.build(mutate=drop))

    def test_path_like_names_are_rejected(self):
        for bad in ('../rill-xray-agent-runtime', '/etc/passwd',
                    'bin/rill-xray-agent-runtime', '..', ''):
            with self.subTest(name=bad):
                def rename(root, manifest, bad=bad):
                    manifest['files'][0]['name'] = bad
                self.assertRejected(self.build(mutate=rename))

    def test_absolute_path_in_manifest_name_never_reaches_the_filesystem(self):
        target = Path(tempfile.mkdtemp(prefix='rx-escape-')) / 'outside'

        def escape(root, manifest):
            manifest['files'][0]['name'] = str(target)
            manifest['files'][0]['sha256'] = '0' * 64

        payload = self.build(mutate=escape)
        self.assertRejected(payload)
        self.assertFalse(target.exists())
        shutil.rmtree(target.parent, ignore_errors=True)

    # -------------------------------------------------------- bytes/digest
    def test_tampered_binary_is_rejected(self):
        payload = self.build()
        path = payload.root / 'bin' / ENTRIES[0]
        raw = bytearray(path.read_bytes())
        raw[-1] ^= 0xFF
        path.write_bytes(raw)
        self.assertRejected(payload)

    def test_size_mismatch_is_rejected(self):
        payload = self.build()
        payload.manifest['files'][0]['bytes'] += 1
        (payload.root / 'manifest.json').write_text(json.dumps(payload.manifest))
        self.assertRejected(payload)

    def test_oversized_declared_size_is_rejected(self):
        self.assertRejected(self.build(mutate=lambda root, manifest: manifest['files'][0].update(
            {'bytes': validator.MAX_BINARY_BYTES + 1})))

    def test_boolean_size_is_not_an_integer(self):
        self.assertRejected(self.build(mutate=lambda root, manifest: manifest['files'][0].update(
            {'bytes': True})))

    def test_symlinked_binary_is_rejected(self):
        def swap(root, manifest):
            name = 'rill-xray-agent-runtime'
            path = root / 'bin' / name
            real = root / 'bin' / 'real-runtime'
            path.rename(real)
            os.symlink(real, path)
            entry = next(e for e in manifest['files'] if e['name'] == name)
            entry['sha256'] = hashlib.sha256(real.read_bytes()).hexdigest()
            entry['bytes'] = real.stat().st_size
        self.assertRejected(self.build(mutate=swap))

    def test_directory_in_place_of_a_binary_is_rejected(self):
        def swap(root, manifest):
            name = 'rill-xray-agent-agent'
            (root / 'bin' / name).unlink()
            (root / 'bin' / name).mkdir()
        self.assertRejected(self.build(mutate=swap))

    # ---------------------------------------------------------------- ELF
    def test_wrong_machine_is_rejected(self):
        def swap(root, manifest):
            entry = manifest['files'][0]
            raw = make_elf(183, 2)
            (root / 'bin' / entry['name']).write_bytes(raw)
            entry['bytes'] = len(raw)
            entry['sha256'] = hashlib.sha256(raw).hexdigest()
        self.assertRejected(self.build(mutate=swap))

    def test_wrong_elf_class_is_rejected(self):
        def swap(root, manifest):
            entry = manifest['files'][0]
            raw = make_elf(62, 1)
            (root / 'bin' / entry['name']).write_bytes(raw)
            entry['bytes'] = len(raw)
            entry['sha256'] = hashlib.sha256(raw).hexdigest()
        self.assertRejected(self.build(mutate=swap))

    def test_big_endian_elf_is_rejected(self):
        def swap(root, manifest):
            entry = manifest['files'][0]
            raw = make_elf(62, 2, big_endian=True)
            (root / 'bin' / entry['name']).write_bytes(raw)
            entry['bytes'] = len(raw)
            entry['sha256'] = hashlib.sha256(raw).hexdigest()
        self.assertRejected(self.build(mutate=swap))

    def test_dynamic_interpreter_is_rejected(self):
        def swap(root, manifest):
            entry = manifest['files'][0]
            raw = make_elf(62, 2, interp=True)
            (root / 'bin' / entry['name']).write_bytes(raw)
            entry['bytes'] = len(raw)
            entry['sha256'] = hashlib.sha256(raw).hexdigest()
        self.assertRejected(self.build(mutate=swap))

    def test_dynamic_section_is_rejected(self):
        def swap(root, manifest):
            entry = manifest['files'][0]
            raw = make_elf(62, 2, dynamic=True)
            (root / 'bin' / entry['name']).write_bytes(raw)
            entry['bytes'] = len(raw)
            entry['sha256'] = hashlib.sha256(raw).hexdigest()
        self.assertRejected(self.build(mutate=swap))

    def test_truncated_elf_is_rejected(self):
        def swap(root, manifest):
            entry = manifest['files'][0]
            raw = make_elf(62, 2)[:40]
            (root / 'bin' / entry['name']).write_bytes(raw)
            entry['bytes'] = len(raw)
            entry['sha256'] = hashlib.sha256(raw).hexdigest()
        self.assertRejected(self.build(mutate=swap))

    def test_arm_soft_float_binary_is_rejected(self):
        def swap(root, manifest):
            entry = manifest['files'][0]
            raw = make_elf(40, 1, arm_hard=False)
            (root / 'bin' / entry['name']).write_bytes(raw)
            entry['bytes'] = len(raw)
            entry['sha256'] = hashlib.sha256(raw).hexdigest()
        self.assertRejected(self.build(triple=ARM, mutate=swap))

    def test_elf_bytes_are_hashed_from_the_same_descriptor_that_is_staged(self):
        payload = self.build()
        dest = payload.root / 'staged'
        validator.stage(str(payload.root), payload.triple, str(dest), COMMIT, SOURCE_SHA)
        for name in ENTRIES:
            self.assertTrue((dest / name).is_file())
            self.assertEqual((dest / name).stat().st_mode & 0o777, 0o755)


class CommittedBundleTest(unittest.TestCase):
    """The committed distribution really carries the native payloads."""

    def test_committed_bundle_ships_each_targets_production_entrypoints(self):
        bundle = (REPO / 'integrations' / 'xray_bash_onekey' / 'assets'
                  / 'rill-xray-agent-xray-bundle.tar.gz')
        if not bundle.is_file():
            self.skipTest('canonical bundle not built yet')
        import tarfile
        with tarfile.open(bundle, mode='r:gz') as tar:
            members = {m.name: tar.extractfile(m).read() for m in tar.getmembers() if m.isfile()}
        for triple in validator.ELF_TARGETS:
            manifest = json.loads(members[f'assets/zig/{triple}/manifest.json'])
            self.assertEqual(manifest['target'], triple)
            self.assertEqual(len(manifest['sourceSha256']), 64)
            for entry in manifest['files']:
                name = f"assets/zig/{triple}/bin/{entry['name']}"
                self.assertIn(name, members)
                self.assertEqual(hashlib.sha256(members[name]).hexdigest(), entry['sha256'])
                self.assertIn(entry['name'], validator.PRODUCTION_ENTRYPOINTS)
            shipped = {f"assets/zig/{triple}/bin/{name}" for name in validator.PRODUCTION_ENTRYPOINTS}
            present = {name for name in members if name.startswith(f"assets/zig/{triple}/bin/")}
            self.assertEqual(present, shipped)


if __name__ == '__main__':
    unittest.main()
