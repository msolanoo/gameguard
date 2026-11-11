#!/usr/bin/env python3
"""Turn GameGuard usage.log + web.jsonl into per-day report documents.
Usage: summarize.py USAGE_LOG WEB_JSONL OUT_DIR   (either input may be missing)
Writes OUT_DIR/d-YYYY-MM-DD.json for each day and OUT_DIR/meta.json."""
import json, os, re, sys
from collections import defaultdict, OrderedDict
from datetime import datetime, timezone
from urllib.parse import urlparse, parse_qs

MAX_PAGES = 400
BG_SHARE = 0.9      # an app present in >=90% of the day's logged minutes (and >=60 min) is background noise

def host_of(u):
    try:
        h = (urlparse(u).hostname or '').lower()
    except Exception:
        return ''
    for p in ('www.', 'm.'):
        if h.startswith(p): h = h[len(p):]
    return h

def read_lines(path):
    if not path or not os.path.exists(path): return []
    with open(path, encoding='utf-8-sig', errors='replace') as f:
        return [l.rstrip('\r\n') for l in f if l.strip()]

def youtube_id(u):
    try: p = urlparse(u)
    except Exception: return None
    h = (p.hostname or '').lower()
    if h.endswith('youtube.com') or h.endswith('youtube-nocookie.com'):
        if p.path == '/watch': return (parse_qs(p.query).get('v') or [None])[0]
        m = re.match(r'^/(shorts|live|embed)/([\w-]{6,})', p.path)
        if m: return m.group(2)
    if h == 'youtu.be':
        m = re.match(r'^/([\w-]{6,})', p.path)
        if m: return m.group(1)
    return None

SEARCH = [('google', r'(^|\.)google\.[a-z.]+$', '/search', 'q'), ('bing', r'(^|\.)bing\.com$', '/search', 'q'),
          ('duckduckgo', r'(^|\.)duckduckgo\.com$', '/', 'q'), ('youtube', r'(^|\.)youtube\.com$', '/results', 'search_query'),
          ('yahoo', r'(^|\.)search\.yahoo\.com$', '/search', 'p'), ('roblox', r'(^|\.)roblox\.com$', '/discover', 'Keyword')]
def search_of(u):
    try: p = urlparse(u)
    except Exception: return None
    h = (p.hostname or '').lower()
    for name, hre, path, key in SEARCH:
        if re.search(hre, h) and p.path.startswith(path):
            q = (parse_qs(p.query).get(key) or [None])[0]
            if q: return name, q
    return None

def clean_title(t):
    t = re.sub(r'\s+-\s+YouTube( Music)?$', '', t or '').strip()
    return t

def hm(ts): return ts[11:16]

def build(usage_path, web_path):
    days = defaultdict(lambda: {'date': None, 'usage': {'loggedMinutes': 0, 'trackedMinutes': 0, 'apps': []},
                                'web': {'visits': 0, 'sites': [], 'youtube': [], 'searches': [], 'pages': [], 'pagesTotal': 0}})
    # ---- usage ----
    per = defaultdict(lambda: defaultdict(lambda: {'min': set(), 'tmin': set(), 'blocked': set(), 'tracked': False, 'hours': defaultdict(int)}))
    minutes_any = defaultdict(set); minutes_tracked = defaultdict(set)
    for line in read_lines(usage_path):
        parts = line.split('|')
        if len(parts) != 3 or not re.match(r'^\d{4}-\d\d-\d\d \d\d:\d\d$', parts[0]): continue
        stamp, app, flag = parts
        day, hhmm = stamp[:10], stamp[11:]
        a = per[day][app]
        if flag == 'K':
            a['blocked'].add(hhmm); a['tracked'] = True
            continue
        if hhmm in a['min']: continue
        a['min'].add(hhmm); a['hours'][hhmm[:2]] += 1
        if flag == 'T': a['tracked'] = True; a['tmin'].add(hhmm)
        minutes_any[day].add(hhmm)
    for day, apps in per.items():
        d = days[day]; d['date'] = day
        logged = len(minutes_any[day]) or 1
        out = []; active = set(); trk = set()
        for name, a in apps.items():
            mins = sorted(a['min'])
            # present nearly every logged minute and never blocked: a background program (e.g. Wallpaper Engine sits in a Steam folder)
            bg = len(mins) / logged >= BG_SHARE and ((not a['tracked'] and len(mins) >= 60) or (a['tracked'] and not a['blocked'] and len(mins) >= 120))
            if not bg: active |= a['min']; trk |= a['tmin']
            out.append({'name': name, 'minutes': len(mins), 'blocked': len(a['blocked']), 'tracked': a['tracked'], 'background': bg,
                        'hours': dict(sorted(a['hours'].items())), 'first': mins[0] if mins else '', 'last': mins[-1] if mins else ''})
        out.sort(key=lambda x: (-x['minutes'], -x['blocked'], x['name'].lower()))
        d['usage'] = {'loggedMinutes': len(minutes_any[day]), 'activeMinutes': len(active), 'trackedMinutes': len(trk), 'apps': out}
    # ---- web ----
    pages = defaultdict(list)
    for line in read_lines(web_path):
        try: r = json.loads(line)
        except Exception: continue
        if not isinstance(r, dict) or not r.get('t') or not r.get('u'): continue
        pages[r['t'][:10]].append(r)
    for day, rows in pages.items():
        d = days[day]; d['date'] = day
        rows.sort(key=lambda r: r['t'])
        sites = OrderedDict(); yt = OrderedDict(); searches = []; plist = []
        last_seen = {}
        for r in rows:
            u, t = r['u'], r['t']
            h = host_of(u)
            s = sites.setdefault(h, {'domain': h, 'visits': 0, 'first': hm(t), 'last': hm(t)})
            s['visits'] += 1; s['last'] = hm(t)
            vid = youtube_id(u)
            if vid:
                e = yt.get(vid)
                title = clean_title(r.get('ti'))
                if e is None:
                    yt[vid] = {'id': vid, 'title': title if title.lower() != 'youtube' else '', 'url': u, 't': hm(t), 'visits': 1,
                               'short': '/shorts/' in u, 'seconds': int(r.get('d') or 0)}
                else:
                    e['visits'] += 1; e['seconds'] += int(r.get('d') or 0)
                    if title and title.lower() != 'youtube': e['title'] = title
            se = search_of(u)
            if se and not (searches and searches[-1]['q'] == se[1]):
                searches.append({'t': hm(t), 'engine': se[0], 'q': se[1]})
            key = u
            prev = last_seen.get(key)
            tmin = int(t[11:13]) * 60 + int(t[14:16])
            if prev is not None and tmin - prev < 5: continue
            last_seen[key] = tmin
            plist.append({'t': hm(t), 'b': r.get('b', ''), 'h': h, 'ti': (r.get('ti') or '')[:140], 'u': u[:220]})
        top = sorted(sites.values(), key=lambda s: (-s['visits'], s['domain']))[:40]
        d['web'] = {'visits': len(rows), 'sites': top, 'youtube': list(yt.values()), 'searches': searches[:200],
                    'pages': plist[-MAX_PAGES:], 'pagesTotal': len(plist)}
    return days

def main():
    usage_path, web_path, out = sys.argv[1:4]
    os.makedirs(out, exist_ok=True)
    days = build(usage_path, web_path)
    meta_days = []
    for day in sorted(days, reverse=True):
        d = days[day]
        with open(os.path.join(out, 'd-%s.json' % day), 'w') as f: json.dump(d, f, separators=(',', ':'))
        meta_days.append({'date': day, 'trackedMinutes': d['usage']['trackedMinutes'], 'activeMinutes': d['usage'].get('activeMinutes', 0),
                          'visits': d['web']['visits'], 'videos': len(d['web']['youtube']),
                          'blocked': sum(a['blocked'] for a in d['usage']['apps'])})
    meta = {'generatedAt': datetime.now(timezone.utc).isoformat(timespec='seconds'), 'days': meta_days}
    with open(os.path.join(out, 'meta.json'), 'w') as f: json.dump(meta, f, separators=(',', ':'))
    print('days:', [m['date'] for m in meta_days])

if __name__ == '__main__': main()
