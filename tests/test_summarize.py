import json
import os
import sys
import tempfile
import unittest

sys.path.insert(0, os.path.join(os.path.dirname(__file__), '..'))
import summarize  # noqa: E402


class UrlHelpers(unittest.TestCase):
    def test_host_drops_common_prefixes(self):
        self.assertEqual(summarize.host_of('https://www.example.com/a'), 'example.com')

    def test_youtube_id(self):
        self.assertEqual(summarize.youtube_id('https://www.youtube.com/watch?v=abc123xyz'), 'abc123xyz')
        self.assertEqual(summarize.youtube_id('https://youtu.be/abc123xyz'), 'abc123xyz')
        self.assertIsNone(summarize.youtube_id('https://example.com/watch?v=abc123xyz'))

    def test_search_terms(self):
        self.assertEqual(summarize.search_of('https://www.google.com/search?q=chess+openings'),
                         ('google', 'chess openings'))


class Build(unittest.TestCase):
    def write(self, text):
        f = tempfile.NamedTemporaryFile('w', delete=False, encoding='utf-8')
        f.write(text)
        f.close()
        self.addCleanup(os.remove, f.name)
        return f.name

    def test_counts_minutes_and_blocks(self):
        usage = self.write('2026-01-05 17:00|Steam|T\n'
                           '2026-01-05 17:00|Steam|T\n'
                           '2026-01-05 17:01|Steam|T\n'
                           '2026-01-05 19:00|Steam|K\n'
                           'not a log line\n')
        web = self.write(json.dumps({'t': '2026-01-05T17:02:00', 'u': 'https://example.com/'}) + '\n')
        day = summarize.build(usage, web)['2026-01-05']
        app = day['usage']['apps'][0]
        self.assertEqual((app['minutes'], app['blocked']), (2, 1))
        self.assertEqual(day['usage']['trackedMinutes'], 2)
        self.assertEqual(day['web']['visits'], 1)

    def test_missing_inputs(self):
        self.assertEqual(dict(summarize.build(None, None)), {})


if __name__ == '__main__':
    unittest.main()
