#!/usr/bin/env python3
"""Offline checks. With --source DIR, also verify the original public snapshots."""
import argparse
from hashlib import sha256
import json
from pathlib import Path
import re
from zipfile import ZipFile

ROOT = Path(__file__).resolve().parents[2]
TABLE = ROOT / 'app/Madeira/SteamDownloadRegions.json'
# Independent fingerprints of App 7 client_cell_list (change 40529685) and
# Valve DownloadRegion_* dictionaries excluding the default placeholder.
HASHES = ('c9c4580c6cc47e69892f89620cc9ef00a3cd777c6a6bf7bcd874b5d2e3020a6e',
          '26a534e07b6ddb484967109206da5e872659a28ec534333d86ed079bf781ac44',
          'fa99acc5f82188232d418125c1ea15ada01601a98941f25e844508975edb9c1c')


def unique(pairs):
    result = {}
    for key, value in pairs:
        if key in result:
            raise ValueError(f'duplicate key: {key}')
        result[key] = value
    return result


def source(folder):
    app = json.loads((folder / 'info7.json').read_bytes(), object_pairs_hook=unique)['data']['7']
    assert app['appid'] == '7' and app['common']['name'] == 'Steam Client'
    cells = app['config']['client_cell_list']
    manifest = (folder / 'steam_client_win64').read_text()
    labels = []
    for filename, package, language in [('strings.zip', 'strings_en_all', 'english'),
                                        ('all.zip', 'strings_all', 'schinese')]:
        path = folder / filename
        block = re.search(r'"' + package + r'"\s*\{([^}]+)\}', manifest)[1]
        assert sha256(path.read_bytes()).hexdigest() == re.search(r'"sha2"\s*"(\w+)"', block)[1]
        with ZipFile(path) as archive:
            data = archive.read('public/steamui_' + language + '.txt').decode('utf-8-sig')
        names = unique(re.findall(r'"DownloadRegion_([^"]+)"\s*"([^"]+)"', data))
        names.pop('default')
        assert set(names) == {item['loc_name'] for item in cells.values()}
        labels.append(names)
    rows = []
    for key in sorted(cells, key=int):
        item = cells[key]
        assert str(int(key)) == key and 0 < int(key) <= 4294967295
        assert set(item) <= {'loc_name', 'steamchina'} and item.get('steamchina') in (None, '1')
        loc = item['loc_name']
        rows.append(dict(id=int(key), key=loc, zh=labels[1][loc], en=labels[0][loc],
                         steamChina='steamchina' in item))
    return rows


def check(rows):
    ids = [row['id'] for row in rows]
    assert len(rows) == 186 and ids == sorted(set(ids)) and (min(ids), max(ids)) == (1, 226)
    assert all(type(row['id']) is int and type(row['steamChina']) is bool for row in rows)
    cells = {str(r['id']): dict(loc_name=r['key'], **({'steamchina': '1'} if r['steamChina'] else {}))
             for r in rows}
    labels = [unique((r['key'], r[lang]) for r in rows) for lang in ('en', 'zh')]
    for mapping, digest in zip([cells, *labels], HASHES):
        assert sha256(json.dumps(mapping, sort_keys=True, ensure_ascii=False).encode()).hexdigest() == digest
    assert cells['47']['loc_name'] == 'cn_shanghai' and cells['64']['loc_name'] == 'us_la'
    assert sum(r['steamChina'] for r in rows) == 23 and '123' not in cells
    assert all(len(set(lang.values())) == 186 for lang in labels)
    report = (ROOT / 'docs/BUILD135_STEAM_REGIONS_ZH_CN.md').read_text()
    assert [line for line in report.splitlines() if re.match(r'^\| \d+ ', line)] == [
        f"| {r['id']} | {r['zh']} | {r['en']} | `{r['key']}` | {'1' if r['steamChina'] else ''} |"
        for r in rows]
    print('PASS: 186 unique cells, 23 Steam China flags, both localized lists match pinned snapshots')


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--source', type=Path)
    parser.add_argument('--emit', action='store_true', help='print candidate JSON for review')
    args = parser.parse_args()
    if args.emit:
        if not args.source:
            parser.error('--emit requires --source')
        print('[\n' + ',\n'.join('  ' + json.dumps(row, ensure_ascii=False) for row in source(args.source)) + '\n]')
    else:
        rows = json.loads(TABLE.read_bytes(), object_pairs_hook=unique)
        if args.source:
            assert rows == source(args.source)
        check(rows)
