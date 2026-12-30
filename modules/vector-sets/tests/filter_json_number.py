from test import TestCase


class VSIMFilterJSONNumberParsing(TestCase):
    def getname(self):
        return "[regression] VSIM FILTER rejects truncated or badly terminated JSON numbers"

    def test(self):
        # A number literal longer than the parser buffer used to be silently
        # truncated, so 1e-254 was compared as 0. Such a literal must instead
        # be rejected (the element simply does not match).
        long256 = "0." + "0" * 253 + "1"      # 256 characters, value 1e-254
        long255 = "0." + "0" * 252 + "1"      # 255 characters, value 1e-253

        for name, attr in (("truncated", "{\"a\":%s}" % long256),
                           ("atlimit", "{\"a\":%s}" % long255),
                           ("badtail", "{\"a\":1x}"),
                           ("ok", "{\"a\":1}")):
            self.redis.execute_command('VADD', self.test_key, 'VALUES', 3,
                                       0.1, 0.2, 0.3, name, 'SETATTR', attr)

        def sim(expr):
            res = self.redis.execute_command('VSIM', self.test_key, 'VALUES', 3,
                                             0.1, 0.2, 0.31, 'FILTER', expr,
                                             'COUNT', 10)
            return sorted(n.decode() if isinstance(n, bytes) else n for n in res)

        # Neither 1e-254 nor 1e-253 is zero, so nothing must match '.a == 0'.
        assert sim('.a == 0') == [], \
            "an over-long number literal must not be compared as 0"

        # The 255-character literal still fits the buffer and keeps working.
        assert sim('.a > 0') == ['atlimit', 'ok'], \
            "255-character number and plain integer should both match '.a > 0'"

        # Numbers must be followed by a valid JSON delimiter.
        assert sim('.a == 1') == ['ok'], \
            "attribute with an invalid character after the number must not match"
