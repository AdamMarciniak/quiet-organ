import importlib.util
import pathlib
import unittest

spec=importlib.util.spec_from_file_location('transfer',pathlib.Path(__file__).parents[1]/'scripts/lan-transfer.py')
transfer=importlib.util.module_from_spec(spec);spec.loader.exec_module(transfer)
class RangeTests(unittest.TestCase):
    def test_ranges(self):
        self.assertEqual(transfer.byte_range(None,100),(0,99,False))
        self.assertEqual(transfer.byte_range('bytes=30-',100),(30,99,True))
        self.assertEqual(transfer.byte_range('bytes=20-39',100),(20,39,True))
        self.assertEqual(transfer.byte_range('bytes=-10',100),(90,99,True))
        self.assertEqual(transfer.byte_range('bytes=90-200',100),(90,99,True))
    def test_invalid(self):
        for value in ['bytes=100-','bytes=20-10','bytes=-0','bytes=0-2,5-9','items=0-2','bytes=nope']:
            with self.subTest(value=value),self.assertRaises(ValueError):transfer.byte_range(value,100)
if __name__=='__main__':unittest.main()
