"""Unit tests for ios_binary flag normalization and C++/Objective-C++ RTTI gating."""

import unittest

from tools.kernel import ios_binary


class IosBinaryFlagsTest(unittest.TestCase):
    def test_optimize_flags_upgrades_o2_and_preserves_os(self):
        self.assertEqual(ios_binary.optimize_flags(['-O2', '-Wall']), ['-O3', '-Wall'])
        self.assertEqual(ios_binary.optimize_flags(['-Os', '-Wall']), ['-Os', '-Wall'])
        self.assertEqual(ios_binary.optimize_flags(['-O0', '-Wall']), ['-O0', '-Wall'])
        self.assertEqual(ios_binary.optimize_flags(['-O3', '-Wall']), ['-O3', '-Wall'])
        self.assertEqual(ios_binary.optimize_flags(['-Wall']), ['-O3', '-Wall'])

    def test_cxx_only_flags_gates_no_rtti_to_cxx_and_objcxx(self):
        self.assertEqual(ios_binary.cxx_only_flags(['foo.c', '-Wall']), [])
        self.assertEqual(ios_binary.cxx_only_flags(['foo.cpp', '-Wall']), ['-fno-rtti'])
        self.assertEqual(ios_binary.cxx_only_flags(['foo.mm', '-fobjc-arc']), ['-fno-rtti'])
        self.assertEqual(ios_binary.cxx_only_flags(['foo.cpp', '-frtti']), [])
        self.assertEqual(ios_binary.cxx_only_flags(['foo.cpp', '-fno-rtti']), [])


if __name__ == '__main__':
    unittest.main()
