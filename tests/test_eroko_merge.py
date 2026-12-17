from pathlib import Path
from tempfile import TemporaryDirectory
from unittest import TestCase
from unittest.mock import patch
from tools import merge_core as core


class MergeTests(TestCase):
    def test_local_edits_and_remote_add_delete(self):
        old = {'native/a': b'initial', 'native/b': b'old', 'native/c': b'keep'}
        here = dict(old, **{'native/a': b'local'})
        incoming = {'native/a': b'initial', 'native/b': b'new', 'native/d': b'new'}
        self.assertEqual(core.plan(core.hashes(old), here, incoming),
                         ({'native/b': b'new','native/c': None,'native/d': b'new'}, []))

    def test_overlapping_and_nonoverlapping(self):
        old = {'native/a': b'a\nb\nc\nd\ne\nf\ng\nh\n'}
        local = {'native/a': old['native/a'].replace(b'a',b'1')}
        remote = {'native/a': old['native/a'].replace(b'h',b'2')}
        self.assertEqual(core.plan(core.hashes(old),local,remote)[1],['native/a'])
        self.assertEqual(core.plan(core.hashes(old),local,remote,old),
                         ({'native/a': b'1\nb\nc\nd\ne\nf\ng\n2\n'}, []))
        self.assertEqual(core.plan(core.hashes(old),local,{},old)[1],['native/a'])

    def test_scope(self):
        for p in ['../native/a', 'native/../../README.md', 'clients/apple/Eroko.xcconfig',
                  '/native/a', 'native/park-engine/src/lib.rs','native//a']:
            self.assertFalse(core.safe(p))

    def test_rollback(self):
        with TemporaryDirectory() as temp:
            root = Path(temp).resolve()
            (root/'native').mkdir()
            (root/'native/a').write_bytes(b'old')
            real = core.replace
            def fail(path, data):
                if path.name == 'b': raise OSError('simulated failure')
                real(path, data)
            with patch.object(core, 'replace', fail), self.assertRaises(OSError):
                core.install(root, {'native/a': b'old'}, {'native/a': b'new', 'native/b': b'new'})
            self.assertEqual((root/'native/a').read_bytes(), b'old')
            self.assertFalse((root/'native/b').exists())

    def test_symlink(self):
        with TemporaryDirectory() as temp:
            root = Path(temp).resolve()
            (root/'native').mkdir()
            (root/'native/b').write_bytes(b'old')
            (root/'native/a').symlink_to('b')
            with self.assertRaises(ValueError):
                core.install(root, {'native/a': b'old'}, {'native/a': b'new'})
            self.assertEqual((root/'native/b').read_bytes(), b'old')
