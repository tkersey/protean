import unittest

from kill_matrix import passes
from power_loss import Volume, compare, cut_images


class PowerCuts(unittest.TestCase):
    def test_file_flush_does_not_persist_directory_unlink(self):
        volume = Volume({1: b"", 5: b"db", 6: b"journal", 8: b"old seal"})
        volume.apply("u", 6, 0, b"")
        volume.apply("w", 8, 0, b"new")
        volume.apply("F", 8, 0, b"")
        self.assertEqual(volume.image(lambda i, c: 0)[6], b"journal")
        volume.apply("S", 1, 0, b"")
        self.assertIn(6, volume.image(lambda i, c: 0))
        volume.apply("F", 8, 0, b"")
        self.assertNotIn(6, volume.image(lambda i, c: 0))

    def test_failed_writeback_requires_rewriting_the_cached_bytes(self):
        volume = Volume({1: b"", 8: b"old"})
        volume.apply("w", 8, 0, b"new")
        volume.apply("e", 8, 0, b"")
        volume.apply("F", 8, 0, b"")
        self.assertEqual(volume.image(lambda i, c: 1)[8], b"new")
        self.assertEqual(volume.image(lambda i, c: 0)[8], b"old")
        volume.apply("w", 8, 0, b"new")
        volume.apply("F", 8, 0, b"")
        self.assertEqual(volume.image(lambda i, c: 0)[8], b"new")

    def test_nonprefix_and_torn_writes_are_distinct(self):
        volume = Volume({1: b"", 7: b"abcdefgh"})
        volume.apply("w", 7, 0, b"ABCD")
        volume.apply("w", 7, 4, b"EFGH")
        variants = {image[7] for _, image in cut_images(volume)}
        self.assertTrue({b"abcdEFGH", b"abCDefGH", b"ABcdEFgh"} <= variants)
        self.assertIn(b"abcdefgh", variants)
        self.assertIn(b"ABCDEFGH", variants)

    def test_acknowledged_and_dispatched_head_cannot_disappear(self):
        reference = {1: (b"p", b"h", b"d")}
        state = (1, b"p", b"h", {b"sent"}, b"d")
        compare(state, reference, 1, 2, {b"sent"})
        for damaged, floor, attempts in (
            (state, 2, set()), (state, 1, {b"lost"}),
            ((1, b"p", b"h", set(), b"other"), 1, set()),
        ):
            with self.assertRaises(ValueError):
                compare(damaged, reference, floor, 2, attempts)

    def test_matrix_rejects_failed_or_unattached_reopen(self):
        clean = dict(killed=True, attached=True, storage_errors=[], fail=[], exit=-9)
        self.assertTrue(passes(dict(kills=[clean], reopen=clean)))
        for change in (dict(attached=False), dict(storage_errors=["CorruptState"]),
                       dict(fail=["FAIL"]), dict(exit=1, killed=False)):
            self.assertFalse(passes(dict(kills=[clean], reopen={**clean, **change})))
        self.assertFalse(passes(dict(kills=[{**clean, "killed": False}], reopen=clean)))


if __name__ == "__main__":
    unittest.main()
