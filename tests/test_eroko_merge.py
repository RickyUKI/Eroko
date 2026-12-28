from pathlib import Path
from tempfile import TemporaryDirectory
from unittest import TestCase
from unittest.mock import patch
from tools import merge_core as core


class MergeTests(TestCase):
    def test_local_edits_and_remote_add_delete(self):
        old = {'native/park-ffi/a': b'initial', 'native/park-ffi/b': b'old', 'native/park-ffi/c': b'keep'}
        here = dict(old, **{'native/park-ffi/a': b'local'})
        incoming = {'native/park-ffi/a': b'initial', 'native/park-ffi/b': b'new', 'native/park-ffi/d': b'new'}
        self.assertEqual(core.plan(core.hashes(old), here, incoming),
                         ({'native/park-ffi/b': b'new','native/park-ffi/c': None,'native/park-ffi/d': b'new'}, []))

    def test_overlapping_and_nonoverlapping(self):
        old = {'native/park-ffi/a': b'a\nb\nc\nd\ne\nf\ng\nh\n'}
        local = {'native/park-ffi/a': old['native/park-ffi/a'].replace(b'a',b'1')}
        remote = {'native/park-ffi/a': old['native/park-ffi/a'].replace(b'h',b'2')}
        self.assertEqual(core.plan(core.hashes(old),local,remote)[1],['native/park-ffi/a'])
        self.assertEqual(core.plan(core.hashes(old),local,remote,old),
                         ({'native/park-ffi/a': b'1\nb\nc\nd\ne\nf\ng\n2\n'}, []))
        self.assertEqual(core.plan(core.hashes(old),local,{},old)[1],['native/park-ffi/a'])

    def test_scope(self):
        for p in ['../native/a', 'native/../../README.md', 'clients/apple/Eroko.xcconfig',
                  '/native/a', 'native/park-engine/src/lib.rs','native//a']:
            self.assertFalse(core.safe(p))

    def test_only_apple_core_is_merged(self):
        for name in ("native/park-daemon/src/main.rs", "native/park-new-client/Cargo.toml",
                     "native/park-domain/src/updates.rs", "native/park-ffi/src/source_service/updates.rs",
                     "native/park-ffi/uniffi.toml", "native/park-domain/src/block-vocabulary.json"):
            self.assertFalse(core.safe(name))
        for name in ("native/park-ffi/src/source_service/plugins.rs", "tools/park-bindgen/src/main.rs",
                     "assets/sources/index.json", "assets/sources/yandere.js"):
            self.assertTrue(core.safe(name))
        apple = {"Cargo.toml": (core.ROOT / "Cargo.toml").read_bytes()}
        incoming = {"Cargo.toml": apple["Cargo.toml"].replace(b'members = [', b'members = ["clients/linux", ')}
        self.assertEqual(core.plan(core.hashes(apple), apple, incoming), ({}, ["Cargo.toml"]))
        changed = {"Cargo.toml": apple["Cargo.toml"] + b"\n# shared build configuration\n"}
        self.assertEqual(core.plan(core.hashes(apple), apple, changed), (changed, []))

    def test_rollback(self):
        with TemporaryDirectory() as temp:
            root = Path(temp).resolve()
            (root/'native/park-ffi').mkdir(parents=True)
            (root/'native/park-ffi/a').write_bytes(b'old')
            real = core.replace
            def fail(path, data):
                if path.name == 'b': raise OSError('simulated failure')
                real(path, data)
            with patch.object(core, 'replace', fail), self.assertRaises(OSError):
                core.install(root, {'native/park-ffi/a': b'old'}, {'native/park-ffi/a': b'new', 'native/park-ffi/b': b'new'})
            self.assertEqual((root/'native/park-ffi/a').read_bytes(), b'old')
            self.assertFalse((root/'native/park-ffi/b').exists())

    def test_symlink(self):
        with TemporaryDirectory() as temp:
            root = Path(temp).resolve()
            (root/'native/park-ffi').mkdir(parents=True)
            (root/'native/park-ffi/b').write_bytes(b'old')
            (root/'native/park-ffi/a').symlink_to('b')
            with self.assertRaises(ValueError):
                core.install(root, {'native/park-ffi/a': b'old'}, {'native/park-ffi/a': b'new'})
            self.assertEqual((root/'native/park-ffi/b').read_bytes(), b'old')
